// Decides, per notification, whether Telegram hears about it now, later or never
// (juancode-spvz.2, docs/presence-aware-notifications.md §3). Producers hand over an
// item instead of sending. Away (or mode=always): send now. At desk: info is not sent
// to Telegram (the Mac already banners it); blocking is held and sent after
// escalateMinutes if still unresolved, or at once when presence flips to away.
// Quiet hours (juancode-spvz.3) hold blocking and info from every producer, away or
// not; they are routed afresh when quiet hours end. Urgent ignores them.
// Held items live in memory: after a restart the activity stream replays
// waiting_input, which re-holds session items. A sent item's Telegram messages are
// remembered until it resolves, then edited to say so with their buttons dropped
// (juancode-spvz.5, CLEARED in §3).
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export type NotifyClass = "urgent" | "blocking" | "info";

/** One Telegram message an item sent; `text` is what an edit appends the handled line to. */
export type SentMessage = { chatId: number; messageId: number; text: string };

/** Replace a message's text and drop its keyboard (telegram.ts editMessageText). */
export type EditMessage = (chatId: number, messageId: number, text: string) => Promise<void>;

export const HANDLED_LINE = "✓ Handled";

export interface NotifyItem {
  /** Identity of the thing being notified about; a newer item with the same key
   *  replaces a held one but keeps its escalation deadline (WS replays don't reset it). */
  key: string;
  class: NotifyClass;
  /** The eventual Telegram send, including its dedupe and reply-routing record. Returns
   *  the messages to clear when the item resolves (none for an item with nothing to act on). */
  send: () => Promise<SentMessage[] | void>;
  /** Read at escalation time; a resolved held item is dropped, never sent. */
  isResolved?: () => boolean;
}

export type RoutingConfig = {
  mode: "auto" | "always" | "never";
  idleMinutes: number;
  escalateMinutes: number;
  digestMinutes: number;
};

export const DEFAULT_ROUTING: RoutingConfig = {
  mode: "auto",
  idleMinutes: 3,
  escalateMinutes: 5,
  digestMinutes: 10,
};

export const routingConfigPath = () => join(homedir(), ".juancode", "notify-routing.json");

/** Missing or unreadable file = defaults; a bad field falls back to its default alone. */
export function readRoutingConfig(path = routingConfigPath()): RoutingConfig {
  let raw: Record<string, unknown> = {};
  try {
    const parsed: unknown = JSON.parse(readFileSync(path, "utf8"));
    if (parsed && typeof parsed === "object") raw = parsed as Record<string, unknown>;
  } catch {
    return { ...DEFAULT_ROUTING };
  }
  const minutes = (k: "idleMinutes" | "escalateMinutes" | "digestMinutes") => {
    const v = raw[k];
    return typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : DEFAULT_ROUTING[k];
  };
  const mode = raw.mode === "always" || raw.mode === "never" ? raw.mode : "auto";
  return {
    mode,
    idleMinutes: minutes("idleMinutes"),
    escalateMinutes: minutes("escalateMinutes"),
    digestMinutes: minutes("digestMinutes"),
  };
}

/** The slice of presence.ts the router needs, so tests inject their own. */
export type PresenceSource = {
  isAway(): Promise<boolean>;
  onAway(listener: () => void): () => void;
};

/** What route() did now: sent to Telegram, held for later, dropped, or the send threw. */
export type RouteOutcome = "sent" | "held" | "dropped" | "failed";

const QUIET_POLL_MS = 60_000;

type Held = { item: NotifyItem; timer: ReturnType<typeof setTimeout> };

export class NotifyRouter {
  private held = new Map<string, Held>();
  // shortcut: in memory, so a restart forgets them and those messages keep their keypad;
  // persist beside the approval refs if that turns out to matter.
  private sent = new Map<string, SentMessage[]>();
  private quietHeld = new Map<string, NotifyItem>();
  private quietTimer: ReturnType<typeof setInterval> | null = null;

  constructor(
    private presence: PresenceSource,
    private config: () => RoutingConfig = readRoutingConfig,
    /** Set by the Telegram bridge once it has a token (telegram.ts defaultDeps). */
    public edit?: EditMessage,
    /** Owner quiet hours; index.ts sets the real one once the assistant store exists. */
    public quietNow: () => boolean = () => false,
  ) {
    presence.onAway(() => {
      for (const key of [...this.held.keys()]) void this.release(key);
    });
  }

  async route(item: NotifyItem): Promise<RouteOutcome> {
    const { mode, escalateMinutes } = this.config();
    if (item.class === "urgent") return this.deliver(item);
    if (mode === "never") return "dropped";
    if (this.quiet()) {
      this.holdQuiet(item);
      return "held";
    }
    if (mode === "always") return this.deliver(item);
    if (await this.presence.isAway()) {
      this.forget(item.key); // superseded by this send; must not escalate a duplicate
      return this.deliver(item);
    }
    if (item.class === "info") return "dropped";

    const existing = this.held.get(item.key);
    if (existing) {
      existing.item = item;
      return "held";
    }
    const timer = setTimeout(() => void this.release(item.key), escalateMinutes * 60_000);
    this.held.set(item.key, { item, timer });
    return "held";
  }

  /** Remember messages sent for `key` outside route() (e.g. a chain_ask ping), so
   *  resolve() clears them too. Already resolved = cleared at once. */
  async track(key: string, messages: SentMessage[], isResolved?: () => boolean): Promise<void> {
    if (messages.length === 0) return;
    this.sent.set(key, [...(this.sent.get(key) ?? []), ...messages]);
    // The item can resolve while its send was in flight; resolve() then found nothing.
    if (isResolved?.()) await this.resolve(key);
  }

  /** The item is handled: a held one is dropped, a sent one's messages are edited once
   *  to say so and lose their buttons. Unknown key = nothing to do. */
  async resolve(key: string): Promise<void> {
    this.forget(key);
    this.quietHeld.delete(key);
    const messages = this.sent.get(key);
    if (!messages) return;
    this.sent.delete(key);
    for (const m of messages) {
      try {
        await this.edit?.(m.chatId, m.messageId, `${m.text}\n\n${HANDLED_LINE}`);
      } catch (e) {
        console.warn(`notify ${key} edit failed:`, e instanceof Error ? e.message : e);
      }
    }
  }

  /** Keys currently held, for escalation or until quiet hours end. */
  heldKeys(): string[] {
    return [...new Set([...this.held.keys(), ...this.quietHeld.keys()])];
  }

  /** Once quiet hours are over, routes every item they held, as if it arrived now. */
  async flushQuiet(): Promise<void> {
    if (this.quiet()) return;
    const items = [...this.quietHeld.values()];
    this.quietHeld.clear();
    this.stopQuietTimer();
    for (const item of items) if (!item.isResolved?.()) await this.route(item);
  }

  private quiet(): boolean {
    try {
      return this.quietNow();
    } catch (e) {
      console.warn("quiet hours read failed:", e instanceof Error ? e.message : e);
      return false;
    }
  }

  private holdQuiet(item: NotifyItem) {
    this.forget(item.key);
    this.quietHeld.set(item.key, item);
    this.quietTimer ??= setInterval(() => void this.flushQuiet(), QUIET_POLL_MS);
    this.quietTimer.unref?.();
  }

  private stopQuietTimer() {
    if (this.quietTimer) clearInterval(this.quietTimer);
    this.quietTimer = null;
  }

  private forget(key: string): Held | undefined {
    const h = this.held.get(key);
    if (h) {
      clearTimeout(h.timer);
      this.held.delete(key);
    }
    return h;
  }

  private async release(key: string): Promise<void> {
    const h = this.forget(key);
    if (!h || h.item.isResolved?.()) return;
    if (this.quiet()) this.holdQuiet(h.item);
    else await this.deliver(h.item);
  }

  private async deliver(item: NotifyItem): Promise<RouteOutcome> {
    try {
      const messages = await item.send();
      if (messages) await this.track(item.key, messages, item.isResolved);
      return "sent";
    } catch (e) {
      console.warn(`notify ${item.key} failed:`, e instanceof Error ? e.message : e);
      return "failed";
    }
  }
}
